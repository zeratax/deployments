# checks.x86_64-linux.jellyfin: ../jellyfin.nix and `jellyfin-cutover` against a real Jellyfin that runs
# as root on the container's directories (a unit stands in for the container, a script for the docker
# CLI): held back until the move, the move, what the native one may and may not touch, the way back,
# and the copy of the database before another version. No iGPU here. The script is ./jellyfin.py.
{ pkgs, inputs }:
let
  dockerStub = pkgs.writeShellScriptBin "docker" ''
    echo "$*" >>/tmp/docker.log
    case "$1" in
      inspect) systemctl is-active --quiet old-jellyfin && echo true || echo false ;;
      stop) systemctl stop old-jellyfin ;;
      start) systemctl start old-jellyfin ;;
    esac
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-jellyfin";
  nodes.nas =
    { lib, pkgs, ... }:
    {
      imports = [
        ../jellyfin.nix
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify (onFailure)
      ];
      virtualisation.docker.package = dockerStub;

      # On the NAS the host's /data is Immich's and closed (its module's mediaLocation).
      systemd.tmpfiles.rules = [ "d /data 0700 nobody nogroup -" ];

      users.groups.admin.gid = 10;
      users.groups.render = { };
      users.users.jonaa = {
        isNormalUser = true;
        uid = 1000;
        group = "admin";
      };

      # The container: root, umask 022, the same paths.
      systemd.services.old-jellyfin = {
        path = [ ];
        serviceConfig = {
          ExecStart = "${pkgs.jellyfin}/bin/jellyfin --datadir /config --configdir /config/config --cachedir /cache --logdir /config/log";
          BindPaths = [
            "/volume2/docker/jellyfin/config:/config"
            "/volume2/docker/jellyfin/cache:/cache"
            "/volume1/Media:/data"
          ];
          SuccessExitStatus = "143";
        };
      };

      virtualisation = {
        fileSystems = lib.genAttrs [ "/volume1" "/volume2" ] (_: {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [
            "mode=0755"
            "size=6G"
          ]; # Jellyfin wants 2 GB free
        });
        memorySize = 4096;
        cores = 4;
        diskSize = 4096;
      };
      environment.systemPackages = [
        pkgs.acl
        pkgs.curl
        pkgs.jq
        pkgs.jellyfin-ffmpeg
        pkgs.sqlite
      ];
    };
  testScript = builtins.readFile ./jellyfin.py;
}
