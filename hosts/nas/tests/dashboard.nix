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
          ExecStart = "${pkgs.curl}/bin/curl -sS -o /dev/null http://140.82.121.4:8000/big";
        };
      };

      nas.dashboard = {
        vpnContainer = "tunnel";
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
