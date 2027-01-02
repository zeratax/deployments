# The NAS dashboard, https://nas.internal.abdinghoff.org: what runs, with start, stop and restart, what
# it uses, and a map of the traffic with the internet, by direction and service.
#
# Who gets in: the LAN and the tailnet (the site in caddy.nix), after Authelia's login, group `admin`.
#
# Five processes (dashboard/), so that the parts that hear from outside can do nothing by themselves:
# - nas-dashboard (web.py): the page, and what its tiles showed over time. No rights. Only Caddy can connect to its socket, so no other
#   process on the NAS gets around the login.
# - nas-dashboard-traffic (traffic.py): puts together the kernel's connection table and Caddy's access
#   logs. No rights. Keeps sums per service, place and network for `keepDays`; addresses only in memory.
# - nas-dashboard-flows (flows.py): hands that one the connection table, which takes CAP_NET_ADMIN.
# - nas-dashboard-space (space.py): once a week, at night, what the folders on the pools take. Root, but it may
#   only look; the page gets names and sizes, three levels deep.
# - nas-dashboard-control (control.py): root, for Docker, the user units and start/stop/restart of exactly
#   the services in `nas.dashboard.services`. Those with `core` can only be restarted.
#
# Whoever has the login's cookie is the person: caddy.nix keeps it from the other sites' apps.
#
# Places are DB-IP Lite's files from nixpkgs, as old as its last bump; no address leaves the NAS for it.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nas.dashboard;
  inherit (lib) mkOption types;
  python = pkgs.python3.withPackages (p: [ p.maxminddb ]);

  dashboard = import ./dashboard/package.nix { inherit pkgs; };
  inherit (dashboard) code;

  # Names with `.service`, as systemd shows them.
  unit = n: if builtins.match ".*\\.(service|socket|target)" n != null then n else "${n}.service";
  services = map (
    s:
    s
    // {
      units = map unit s.units;
      successor = map unit s.successor;
      userUnits = map unit s.userUnits;
    }
  ) cfg.services;

  settings = pkgs.writeText "nas-dashboard.json" (
    builtins.toJSON {
      inherit services;
      inherit (cfg)
        user
        group
        vpnContainer
        torrents
        ups
        home
        disks
        keepDays
        deploys
        sites
        addresses
        accessLogs
        ;
      unitNames = lib.mapAttrs' (n: lib.nameValuePair (unit n)) cfg.unitNames;
      origin = "https://${cfg.host}";
      webUser = "nas-dashboard";
      dockerSocket = "/run/docker.sock";
      controlSocket = "/run/nas-dashboard/control.sock";
      trafficSocket = "/run/nas-dashboard/traffic.sock";
      flowsSocket = "/run/nas-dashboard/flows.sock";
      static = "${code}/static";
      space = cfg.space // {
        file = "/var/lib/nas-dashboard-space/folders.json";
      };
      watchingSql = if cfg.watching then "${code}/watching.sql" else "";
      cityDb = pkgs.dbip-city-lite.mmdb;
      asnDb = pkgs.dbip-asn-lite.mmdb;
    }
  );

  run = script: "${python}/bin/python3 -u ${code}/${script} ${settings}";
  socket = name: more: {
    description = "NAS dashboard: ${name}";
    wantedBy = [ "sockets.target" ];
    socketConfig = {
      ListenStream = "/run/nas-dashboard/${name}.sock";
      SocketGroup = "nas-dashboard";
      SocketMode = "0660";
    }
    // more;
  };
  # Give up after five failures in five minutes: only then comes the push (RestartMode=direct).
  limit = {
    startLimitIntervalSec = 300;
    startLimitBurst = 5;
    onFailure = [ config.nas.notify.onFailure ];
  };
  hardening = {
    ProtectSystem = "strict";
    ProtectHome = true;
    PrivateTmp = true;
    PrivateDevices = true;
    NoNewPrivileges = true;
    ProtectClock = true;
    ProtectControlGroups = true;
    ProtectHostname = true;
    ProtectKernelLogs = true;
    ProtectKernelModules = true;
    LockPersonality = true;
    MemoryDenyWriteExecute = true;
    RestrictRealtime = true;
    RestrictSUIDSGID = true;
    SystemCallArchitectures = "native";
    UMask = "0077";
    Restart = "on-failure";
    RestartSec = 5;
    RestartMode = "direct"; # one push when it gives up, not one per retry
    # Addresses are in memory only: not in a core dump or on the swap file either.
    LimitCORE = 0;
    MemorySwapMax = 0;
  };
  known = lib.concatMap (s: s.units ++ s.successor) cfg.services;
  knownUser = lib.concatMap (s: s.userUnits) cfg.services;
  missing =
    all: names:
    lib.filter (n: !(lib.hasInfix "@" n) && !(all ? ${lib.removeSuffix ".service" n})) names;
in
{
  imports = [
    ./notify.nix
    ./sso.nix
  ];

  options.nas.dashboard = {
    host = mkOption {
      type = types.str;
      default = "nas.internal.abdinghoff.org";
      description = "The page's name. Its A record is the NAS's LAN address (ddns.nix).";
    };
    group = mkOption {
      type = types.str;
      default = "admin";
      description = "The LLDAP group that may use it.";
    };
    user = mkOption {
      type = types.str;
      default = "jonaa";
      description = "Whose user units `userUnits` are.";
    };
    services = mkOption {
      description = "What the page lists and may restart, in its order.";
      default = [ ];
      type = types.listOf (
        types.submodule (
          { config, ... }:
          {
            options =
              let
                str =
                  default: description:
                  mkOption {
                    type = types.str;
                    inherit default description;
                  };
                strs =
                  description:
                  mkOption {
                    type = types.listOf types.str;
                    default = [ ];
                    inherit description;
                  };
              in
              {
                name = mkOption {
                  type = types.str;
                  description = "What the page calls it.";
                };
                id = str (lib.toLower (
                  lib.replaceStrings [ " " "(" ")" ":" "." ] [ "-" "" "" "" "" ] config.name
                )) "Its name in requests.";
                group = mkOption {
                  type = types.str;
                  description = "The heading it is under.";
                };
                units = strs "Its systemd units.";
                userUnits = strs "Its units in the user's systemd.";
                containers = strs "Its Docker containers by name, databases first, the main one last.";
                successor = strs "Units that take over from its containers, while their cutover is still to come or fresh: whichever runs counts.";
                restartWith = strs "Containers to restart after it, because they use its network.";
                core = str "" "Others depend on it: it can't be stopped, and a restart asks with this text first.";
                asleep = mkOption {
                  type = types.bool;
                  default = false;
                  description = "Starts when used: not running is fine.";
                };
                probe = str "" "`http://…` (any answer below 500) or `tcp:host:port`: does it answer?";
                answersText = str (
                  if lib.hasPrefix "tcp:" config.probe then "Running, answers" else "Running, its web page answers"
                ) "What the page says when it does.";
                version = str "" "Its version; for containers, their image's when empty.";
                versionFrom = mkOption {
                  type = types.nullOr (types.listOf types.str);
                  default = null;
                  description = "[ url key ]: where the service says its version itself, as JSON.";
                };
                url = str "" "A link to it.";
                note = str "" "A sentence for the page.";
              };
          }
        )
      );
    };
    vpnContainer = mkOption {
      type = types.str;
      default = "";
      description = "The container whose network the downloads share: their connections are read there.";
    };
    torrents = mkOption {
      type = types.str;
      default = "";
      description = "The name of the service that is the torrent client: the page can leave its traffic out.";
    };
    unitNames = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "What the map calls the traffic of units that aren't in `services`.";
    };
    sites = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Caddy's hosts, and what the map calls their visitors' traffic.";
    };
    addresses = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Addresses behind the NAS that are not containers (VMs), and their names.";
    };
    accessLogs = mkOption {
      type = types.str;
      default = "/var/log/caddy/*.edge.log";
      description = "Caddy's access logs (JSON).";
    };
    home = mkOption {
      type = types.attrsOf types.int;
      default = {
        lat = 52;
        lon = 8;
      };
      description = "Where the map puts the NAS, to the whole degree.";
    };
    disks = mkOption {
      type = types.listOf (types.attrsOf types.str);
      default = [ ];
      description = "{ name, path }: file systems whose free space the page shows.";
    };
    ups = mkOption {
      type = types.str;
      default = "";
      description = "The UPS's name in NUT, whose server runs here (ups.nix); empty: none.";
    };
    deploys = mkOption {
      type = types.str;
      default = "";
      description = "Where nas-auto-deploy keeps what runs and what waits (auto-deploy.sh); empty: not shown.";
    };
    watching = mkOption {
      type = types.bool;
      default = false;
      description = "Show who watches something in Jellyfin, from Jellystat's database (jellystat.nix).";
    };
    keepDays = mkOption {
      type = types.ints.positive;
      default = 31;
      description = "How long the traffic sums and the tiles' history are kept.";
    };
    space = {
      skip = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Folders left out when the space is counted: snapshots, which show the same files again.";
      };
      last = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "Folders counted last: a file that is also somewhere else counts there.";
      };
    };
  };

  config = {
    assertions = [
      {
        assertion = missing config.systemd.services known == [ ];
        message = "nas.dashboard.services: no such units: ${toString (missing config.systemd.services known)}";
      }
      {
        assertion = missing config.systemd.user.services knownUser == [ ];
        message = "nas.dashboard.services: no such user units: ${toString (missing config.systemd.user.services knownUser)}";
      }
      {
        assertion =
          lib.allUnique (map (s: s.id) cfg.services) && lib.allUnique (map (s: s.name) cfg.services);
        message = "nas.dashboard.services: two services share a name.";
      }
    ];

    # Fixed ids, as for the other services (users.nix).
    users.users = {
      nas-dashboard = {
        uid = 1140;
        isSystemUser = true;
        group = "nas-dashboard";
      };
      nas-traffic = {
        uid = 1141;
        isSystemUser = true;
        group = "nas-traffic";
      };
    };
    users.groups = {
      nas-dashboard.gid = 1140;
      nas-traffic.gid = 1141;
    };

    # Only the group gets in, whatever Authelia's default is for the other sites.
    services.authelia.instances.main.settings.access_control.rules = lib.mkBefore [
      {
        domain = cfg.host;
        policy = "one_factor";
        subject = [ "group:${cfg.group}" ];
      }
      {
        domain = cfg.host;
        policy = "deny";
      }
    ];

    # Byte counters in the connection table. Connections from before stay without.
    boot.kernelModules = [ "nf_conntrack" ];
    boot.kernel.sysctl."net.netfilter.nf_conntrack_acct" = 1;

    systemd.sockets = {
      # Caddy alone: whoever connects here says who is logged in.
      nas-dashboard = socket "web" {
        SocketUser = config.services.caddy.user;
        SocketGroup = "root";
        SocketMode = "0600";
      };
      nas-dashboard-control = socket "control" { };
      nas-dashboard-traffic = socket "traffic" { };
      nas-dashboard-flows = socket "flows" {
        SocketUser = "nas-traffic";
        SocketGroup = "root";
        SocketMode = "0600";
      };
    };

    # The page with made-up data: dashboard/demo.py.
    system.build.nas-dashboard-demo = dashboard.demo settings;

    systemd.services = {
      # The page's role in Jellystat's database, for the few columns it shows.
      nas-dashboard-watching = lib.mkIf cfg.watching {
        description = "NAS dashboard: may read who watches something";
        wantedBy = [ "multi-user.target" ];
        requires = [ "postgresql.target" ];
        after = [
          "postgresql.target"
          "jellystat.service"
        ];
        onFailure = [ config.nas.notify.onFailure ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "postgres";
          ExecStart = "${lib.getExe' config.services.postgresql.package "psql"} -Xq -v ON_ERROR_STOP=1 -d jellystat -f ${./dashboard/watching-grant.sql}";
        };
      };

      nas-dashboard = limit // {
        description = "NAS dashboard: the page";
        requires = [ "nas-dashboard.socket" ];
        wantedBy = [ "multi-user.target" ];
        path = [ config.systemd.package ] ++ lib.optional cfg.watching config.services.postgresql.package;
        serviceConfig = hardening // {
          ExecStart = run "web.py";
          User = "nas-dashboard";
          Group = "nas-dashboard";
          StateDirectory = "nas-dashboard";
          StateDirectoryMode = "0700";
          CapabilityBoundingSet = "";
          ProtectKernelTunables = true;
          RestrictNamespaces = true;
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_INET"
          ];
          # Its probes ask services on this machine, nobody else.
          IPAddressDeny = "any";
          IPAddressAllow = "localhost";
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
        };
      };

      nas-dashboard-traffic = limit // {
        description = "NAS dashboard: who the NAS talks to";
        requires = [ "nas-dashboard-traffic.socket" ];
        wantedBy = [ "multi-user.target" ];
        path = [ pkgs.iproute2 ];
        serviceConfig = hardening // {
          ExecStart = run "traffic.py";
          User = "nas-traffic";
          Group = "nas-traffic";
          SupplementaryGroups = [
            "nas-dashboard" # the control socket
            config.services.caddy.group # the access logs …
          ];
          InaccessiblePaths = [ "-/var/lib/acme" ]; # … not the certificates' keys
          CapabilityBoundingSet = "";
          StateDirectory = "nas-dashboard-traffic";
          StateDirectoryMode = "0700";
          ProtectKernelTunables = true;
          RestrictNamespaces = true;
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_NETLINK" # ss
          ];
          SystemCallFilter = [
            "@system-service"
            "~@privileged"
          ];
          MemoryMax = "512M";
        };
      };

      nas-dashboard-flows = limit // {
        description = "NAS dashboard: the kernel's connection table";
        requires = [ "nas-dashboard-flows.socket" ];
        path = [ pkgs.conntrack-tools ];
        serviceConfig = hardening // {
          ExecStart = run "flows.py";
          DynamicUser = true;
          AmbientCapabilities = [ "CAP_NET_ADMIN" ];
          CapabilityBoundingSet = [ "CAP_NET_ADMIN" ];
          ProtectKernelTunables = true;
          RestrictNamespaces = true;
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_NETLINK"
          ];
          SystemCallFilter = [ "@system-service" ];
        };
      };

      nas-dashboard-space = {
        description = "NAS dashboard: what takes the space";
        startAt = "*-*-* 05:40"; # after the other nightly walks: what they read is still in memory
        restartIfChanged = false;
        onFailure = [ config.nas.notify.onFailure ];
        serviceConfig = hardening // {
          Type = "oneshot";
          Restart = "no"; # from the start again would be the reading all over
          SuccessExitStatus = "SIGTERM"; # a reboot in between: the next night does it
          # Not on top of a check of the disks, which takes days: tomorrow is early enough. Those are
          # `activating` for as long as they run.
          ExecCondition = pkgs.writeShellScript "nas-dashboard-space-may" ''
            ! systemctl show -p ActiveState --value btrfs-scrub mdcheck_start mdcheck_continue | grep -q ^activ
          '';
          ExecStart = run "space.py"; # returns at once while the last count is younger than six days
          Group = "nas-dashboard";
          StateDirectory = "nas-dashboard-space";
          StateDirectoryMode = "0750";
          UMask = "0027";
          CapabilityBoundingSet = [ "CAP_DAC_READ_SEARCH" ];
          ProtectKernelTunables = true;
          RestrictNamespaces = true;
          PrivateNetwork = true;
          RestrictAddressFamilies = [ "AF_UNIX" ];
          SystemCallFilter = [ "@system-service" ];
          Nice = 19;
          IOSchedulingClass = "idle";
          MemoryHigh = "1G"; # not at the cost of what others have in memory
        };
      };

      nas-dashboard-control = limit // {
        description = "NAS dashboard: start, stop, restart, and what only root sees";
        requires = [ "nas-dashboard-control.socket" ];
        path = [
          config.systemd.package
          pkgs.bash
          pkgs.conntrack-tools
          pkgs.iproute2
          pkgs.util-linux # nsenter
        ];
        serviceConfig = hardening // {
          ExecStart = run "control.py";
          StateDirectory = "nas-dashboard-control"; # who stopped what: containers stay off through a reboot
          StateDirectoryMode = "0700";
          ProtectHome = "read-only"; # the user's systemd is in /run/user
          PrivateNetwork = true;
          CapabilityBoundingSet = [
            "CAP_SETUID" # asks the user's systemd as that user
            "CAP_SETGID"
            "CAP_SYS_ADMIN" # enters the VPN container's network …
            "CAP_SYS_PTRACE"
            "CAP_NET_ADMIN" # … and reads its connections
          ];
          RestrictNamespaces = "net";
          RestrictAddressFamilies = [
            "AF_UNIX"
            "AF_NETLINK"
          ];
        };
      };
    };
  };
}
