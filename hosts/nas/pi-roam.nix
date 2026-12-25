# Pi Roam as a native service, replacing the container /volume2/docker/pi-roam (design: vault
# "hosts/nas/Pi Roam on NixOS"). Package: pkgs/pi-roam (npm, unpatched).
#
# Stage 1: runs NEXT TO the container, with its own fresh data, on 127.0.0.1:8801. Caddy still
# points roam.abdinghoff.org at the container (8799). Open it through a tunnel:
#   ssh -L 8801:127.0.0.1:8801 jonaa@192.168.178.161   then http://localhost:8801
#   (owner link: `sudo -u roam pi-roam login --link` on the NAS; HOME is set by sudo -u's -H)
# The Anthropic sign-in calls back to 127.0.0.1:53692, which the container holds while it runs.
#
# - User `roam` (1120), not jonaa, not root, not in `docker` (that would be root), no sudo
#   (NoNewPrivileges). Home /var/lib/pi-roam on the NVMe system disk; ProtectHome hides /home.
# - `pi-roam start` runs Roam's own supervisor, so restarts from the Plugins page and the agents'
#   restart tool work (`pi-roam server` would run without it).
# - Device policy /etc/pi/pi.json: no plugin folders of the owner's (agents run as `roam` and could
#   edit them, and the server runs what is in them); only the allowed sources install; no Radius
#   relay (public access goes through Caddy).
{
  config,
  lib,
  pkgs,
  ...
}:
let
  port = 8801;
  home = "/var/lib/pi-roam";
  roam = pkgs.pi-roam;
in
{
  users.groups.roam.gid = 1120;
  users.users.roam = {
    isSystemUser = true;
    uid = 1120;
    group = "roam";
    inherit home;
    createHome = true;
    homeMode = "700";
    shell = pkgs.bashInteractive; # $SHELL for the agents' terminals; no password, no ssh login
    packages = [ roam ];
  };

  # Root's and read-only, as Roam requires of device policy (a symlink into the store is fine:
  # only writability by others is refused).
  environment.etc."pi/pi.json".text = builtins.toJSON {
    plugins = {
      ownFolder = false;
      allowSources = [
        # Automation (scheduled runs, HA proposals); the house copy only existed to allow Roam 1.10.
        { git = "github.com/badlogic/pi-roam-automation"; }
      ];
      deny = [ "pi.radius" ];
    };
  };

  systemd.services.pi-roam = {
    description = "Pi Roam agent server";
    documentation = [ "https://pi.dev/roam" ];
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    # What agents in local sessions use; the folder VMs bring their own.
    path = with pkgs; [
      roam
      bashInteractive
      coreutils
      findutils
      gnugrep
      gnused
      gawk
      diffutils
      gnutar
      gzip
      xz
      unzip
      which
      file
      procps
      git
      jujutsu
      openssh
      gh
      curl
      jq
      ripgrep
      fd
      sqlite
      python3
      uv
      config.nix.package
    ];
    environment = {
      HOME = home;
      # nix-shell -p / `#!/usr/bin/env nix-shell`, as for the user units (user-services.nix).
      NIX_PATH = lib.concatStringsSep ":" config.nix.nixPath;
    };
    serviceConfig = {
      Type = "forking";
      GuessMainPID = false;
      User = "roam";
      Group = "roam";
      WorkingDirectory = home;
      ExecStart = "${lib.getExe roam} start --port ${toString port}";
      ExecStop = "${lib.getExe roam} stop --wait 20";
      Restart = "on-failure";
      RestartSec = 5;
      TimeoutStopSec = 40;
      LimitNOFILE = 65536;
      UMask = "0077";

      # Agents run here as `roam`: keep them out of the rest of the box.
      NoNewPrivileges = true;
      ProtectSystem = "strict";
      ReadWritePaths = [ home ];
      ProtectHome = true;
      PrivateTmp = true;
      ProtectKernelTunables = true;
      ProtectKernelModules = true;
      ProtectControlGroups = true;
      RestrictSUIDSGID = true;
      LockPersonality = true;
    };
  };
}
