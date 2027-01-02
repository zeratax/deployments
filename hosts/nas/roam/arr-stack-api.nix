# The "Arr Stack" folder's way to Sonarr and Radarr: its VM (./arr-stack.nix) gets a proxy that adds the
# API key and passes on only what is listed here; anything else is a 403. An API key is the whole app
# (delete titles with their files, add scripts that run in the container, change every setting), so the
# VM never holds one. In the VM: http://10.77.4.1:8237 (Sonarr) and :8238 (Radarr).
#
# What the list can't do: look into a request's body. /command runs any of the app's tasks, and a title's
# PUT can change more than its quality profile. A quality profile's PUT counts for every title that uses
# it; profiles can't be added or deleted. And answers pass unchanged: download links in releases
# and history can hold Prowlarr's API key (Prowlarr itself is out of the VM's reach).
#
# A Caddy of its own, not a site of the NAS's (caddy.nix): the keys stay out of the process that faces the
# internet, and nothing public restarts for them. Reachable from the VM alone: the ports are open on its
# tap only, and only its address is let in.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  vmIp = "10.77.4.2"; # net = 4 in ./arr-stack.nix
  apps = {
    sonarr = {
      port = 8237;
      upstream = 8989;
      key = "MEDIA_VOTE_SONARR_KEY";
      read = "series|series/lookup|episode|episode/ID|history/series";
      title = "series/ID|episode/ID";
      monitor = "episode/monitor";
      files = "episodefile";
    };
    radarr = {
      port = 8238;
      upstream = 7878;
      key = "MEDIA_VOTE_RADARR_KEY";
      read = "movie|movie/lookup|history/movie";
      title = "movie/ID";
      monitor = "";
      files = "moviefile";
    };
  };
  # Whole paths only, an id is a number.
  paths =
    list:
    "^/api/v3/(${
      lib.replaceStrings [ "ID" ] [ "[0-9]+" ] (lib.concatStringsSep "|" (lib.filter (p: p != "") list))
    })$";

  site = name: a: ''
    http://:${toString a.port} {
      @stranger not remote_ip ${vmIp}
      handle @stranger {
        respond 403
      }

      @read {
        method GET
        path_regexp ${
          paths [
            a.read
            a.title
            a.files
            "${a.files}/ID"
            "queue|queue/details|queue/status|history|history/since|blocklist|release|manualimport"
            "wanted/missing|wanted/cutoff|command|command/ID|parse|rename"
            "qualityprofile|qualityprofile/ID|customformat|releaseprofile|language|tag"
            "health|diskspace|system/status"
          ]
        }
      }
      # Search, grab, import; mark a grab as failed.
      @act {
        method POST
        path_regexp ${
          paths [ "command|release|manualimport|queue/grab/ID|queue/grab/bulk|history/failed/ID" ]
        }
      }
      # A title's quality profile and monitoring, and an existing quality profile itself (its cutoff);
      # without a query, so never moveFiles=true.
      @title {
        method PUT
        path_regexp ${
          paths [
            a.title
            a.monitor
            "qualityprofile/ID"
          ]
        }
        expression {query} == ""
      }
      # Queue and blocklist entries, and library files (into the app's recycle bin). No titles.
      @remove {
        method DELETE
        path_regexp ${
          paths [
            "queue/ID|queue/bulk|blocklist/ID|blocklist/bulk"
            "${a.files}/ID|${a.files}/bulk"
          ]
        }
      }

      ${lib.concatMapStrings
        (m: ''
          handle @${m} {
            reverse_proxy 127.0.0.1:${toString a.upstream} {
              header_up X-Api-Key {env.${a.key}}
            }
          }
        '')
        [
          "read"
          "act"
          "title"
          "remove"
        ]
      }
      handle {
        respond 403
      }
      log
    }
  '';

  caddyfile = pkgs.writeText "roam-arr-api.caddyfile" ''
    {
      admin off
      auto_https off
      persist_config off
    }
    ${lib.concatStrings (lib.mapAttrsToList site apps)}
  '';
in
{
  # The keys media-vote.nix already has.
  sops.secrets."media-vote-jobs-env".restartUnits = [ "roam-arr-api.service" ];

  systemd.services.roam-arr-api = {
    description = "Sonarr and Radarr for VM roam-arr, limited to a list of requests";
    wantedBy = [ "multi-user.target" ];
    after = [ "network.target" ];
    environment.HOME = "/var/empty";
    serviceConfig = {
      ExecStart = "${lib.getExe pkgs.caddy} run --adapter caddyfile --config ${caddyfile}";
      EnvironmentFile = config.sops.secrets."media-vote-jobs-env".path;
      # The file's other logins are not for this.
      UnsetEnvironment = [
        "MEDIA_VOTE_JELLYFIN_KEY"
        "MEDIA_VOTE_SEERR_KEY"
        "MEDIA_VOTE_QBITTORRENT_USER"
        "MEDIA_VOTE_QBITTORRENT_PASSWORD"
      ];
      Restart = "on-failure";
      RestartSec = 5;
      DynamicUser = true;
      CapabilityBoundingSet = "";
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ProtectHome = true;
      PrivateDevices = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
        "AF_UNIX"
      ];
      SystemCallArchitectures = "native";
      IPAddressDeny = "any";
      IPAddressAllow = [
        "localhost"
        vmIp
      ];
    };
  };

  networking.firewall.interfaces."vm-roam-arr".allowedTCPPorts = lib.mapAttrsToList (
    _: a: a.port
  ) apps;
}
