# checks.x86_64-linux.dashboard: ../dashboard.nix behind a real Caddy, Authelia and LLDAP, with units, user
# units and containers to restart, and a second VM that plays the internet (its addresses are real ones, so
# that DB-IP Lite knows them). The script is ./dashboard.py.
{ pkgs, inputs }:
let
  # Containers without a registry: a web server, and one that only sleeps.
  image = pkgs.dockerTools.buildLayeredImage {
    name = "test-app";
    tag = "1.5";
    contents = [
      pkgs.busybox
      pkgs.curl
    ];
    config = {
      Labels."org.opencontainers.image.version" = "v1.5.2";
      Cmd = [
        "/bin/sh"
        "-c"
        "mkdir -p /www; echo hello > /www/index.html; exec /bin/httpd -f -p 8080 -h /www"
      ];
    };
  };
  web =
    port:
    "${pkgs.python3}/bin/python3 -m http.server ${toString port} --bind 127.0.0.1 --directory /var/empty";
in
pkgs.testers.runNixOSTest {
  name = "nas-dashboard";

  nodes.world =
    { pkgs, ... }:
    {
      networking.firewall.enable = false;
      networking.interfaces.eth1.ipv4.addresses = [
        {
          address = "9.9.9.9";
          prefixLength = 32;
        }
        {
          address = "140.82.121.4";
          prefixLength = 32;
        }
      ];
      networking.interfaces.eth1.ipv4.routes = [
        {
          address = "192.168.178.0";
          prefixLength = 24;
        }
      ];
      systemd.services.web = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 -m http.server 8000 --bind 0.0.0.0 --directory /srv";
        preStart = "mkdir -p /srv && head -c 2000000 /dev/zero > /srv/big";
      };
      environment.systemPackages = [
        pkgs.curl
        pkgs.iptables
      ];
    };

  nodes.nas =
    { lib, config, ... }:
    {
      imports = [
        ../dashboard.nix
        (import ./sso-common.nix {
          inherit pkgs;
          app = "nas.internal.abdinghoff.org";
          site = ''
            log {
              output file /var/log/caddy/test.edge.log {
                mode 0640
              }
              format json
            }
            ${import ../dashboard/site.nix {
              inherit lib;
              allow = [
                "127.0.0.1/32"
                "192.168.178.0/24"
              ];
            }}
          '';
        })
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify (onFailure)
      ];

      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
        {
          address = "192.168.178.161";
          prefixLength = 24;
        }
      ];
      networking.interfaces.eth1.ipv4.routes = [
        {
          address = "9.9.9.9";
          prefixLength = 32;
        }
        {
          address = "140.82.121.4";
          prefixLength = 32;
        }
      ];
      networking.hosts."127.0.0.1" = [ "auth.abdinghoff.org" ];
      networking.firewall.allowedTCPPorts = [ 443 ];
      networking.firewall.trustedInterfaces = [ "docker0" ];

      virtualisation.docker.enable = true;
      environment.etc."app.tar.gz".source = image;

      users.users.jonaa = {
        isNormalUser = true;
        linger = true;
      };
      systemd.user.services.notes = {
        wantedBy = [ "default.target" ];
        unitConfig.ConditionUser = "jonaa";
        serviceConfig.ExecStart = web 8002;
      };
      systemd.services = {
        shop = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = web 8001;
        };
        # Takes over from the container of that name once its stamp is there, as jellyfin.nix does.
        movies = {
          wantedBy = [ "multi-user.target" ];
          unitConfig.ConditionPathExists = "/var/lib/movies-native";
          serviceConfig.ExecStart = web 8003;
        };
        guest.serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity"; # asleep: not started
        fetch.serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.curl}/bin/curl -sS --limit-rate 2M -o /dev/null http://140.82.121.4:8000/big";
        };
      };

      # Jellystat's tables, as its migrations make them (tests/jellystat.py runs the same SQL on the real ones).
      services.postgresql.enable = true;
      systemd.services.jellystat = {
        wantedBy = [ "multi-user.target" ];
        requires = [ "postgresql.target" ];
        after = [ "postgresql.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          User = "postgres";
        };
        path = [ config.services.postgresql.package ];
        script = ''
          createdb jellystat
          psql -v ON_ERROR_STOP=1 -d jellystat <<'EOF'
          create table jf_activity_watchdog ("Id" text, "UserName" text, "NowPlayingItemName" text, "SeriesName" text,
            "EpisodeId" text, "DeviceName" text, "IsPaused" boolean, "PlayMethod" text, "PlaybackDuration" bigint,
            "ActivityDateInserted" timestamptz, "RemoteEndPoint" text);
          create table jf_playback_activity (like jf_activity_watchdog);
          create table jf_library_episodes ("EpisodeId" text, "ParentIndexNumber" integer, "IndexNumber" integer);
          create table app_config ("JF_API_KEY" text);
          insert into jf_library_episodes values ('e5', 2, 5);
          insert into jf_playback_activity values ('1', 'Anna', 'Pilot', 'Lights', 'e1', 'TV', false, 'DirectPlay', 1800, '2026-12-20 20:00+01', '192.0.2.1');
          EOF
        '';
      };

      # NUT with its simulated UPS: it says what is in the file.
      systemd.tmpfiles.rules = [
        "C /var/lib/ups0.dev 0644 - - - ${pkgs.writeText "ups0.dev" ''
          ups.status: OL
          ups.load: 12
          ups.realpower.nominal: 540
          battery.charge: 100
          battery.charge.low: 15
          battery.runtime: 2640
        ''}"
      ];
      power.ups = {
        enable = true;
        mode = "netserver";
        ups.ups0 = {
          driver = "dummy-ups";
          port = "/var/lib/ups0.dev";
          description = "simulated";
          directives = [ "mode = dummy-once" ];
        };
        upsd.listen = [ { address = "127.0.0.1"; } ];
        upsmon.enable = false;
      };

      nas.dashboard = {
        watching = true;
        ups = "ups0";
        vpnContainer = "tunnel";
        space = {
          skip = [ "/pool/snapshots" ];
          last = [ "/pool/Media/torrents" ];
        };
        disks = [
          {
            name = "System";
            path = "/";
          }
        ];
        services = [
          {
            name = "Shop";
            group = "Units";
            units = [ "shop" ];
            probe = "http://127.0.0.1:8001";
            version = "3.1";
          }
          {
            name = "Guest";
            group = "Units";
            units = [ "guest" ];
            asleep = true;
          }
          {
            name = "Notes";
            group = "Units";
            userUnits = [ "notes" ];
            probe = "http://127.0.0.1:8002";
          }
          {
            name = "App";
            group = "Containers";
            containers = [ "app" ];
            probe = "http://127.0.0.1:8080";
          }
          {
            name = "Movies";
            group = "Containers";
            containers = [ "movies" ];
            successor = [ "movies" ];
            probe = "http://127.0.0.1:8003";
          }
          {
            name = "Downloads";
            group = "Containers";
            containers = [ "downloads" ];
          }
          {
            name = "VPN";
            group = "Containers";
            containers = [ "tunnel" ];
            restartWith = [ "downloads" ];
            core = "Restart the VPN?";
          }
          {
            name = "Caddy";
            group = "Foundation";
            units = [ "caddy" ];
            core = "Restart Caddy?";
          }
        ];
        unitNames.fetch = "Fetcher";
        sites."nas.internal.abdinghoff.org" = "This page";
      };

      environment.etc."dashboard-client.py".source = ./dashboard-client.py;
      environment.systemPackages = [
        pkgs.conntrack-tools
        pkgs.iproute2
        pkgs.iptables
        pkgs.sqlite
        pkgs.util-linux
      ];
      virtualisation = {
        memorySize = 3072;
        cores = 2;
        diskSize = 4096;
      };
    };

  testScript = builtins.readFile ./dashboard.py;
}
