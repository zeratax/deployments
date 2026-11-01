# Docker for step A of the cutover: the OS changes, every container keeps running UNCHANGED on
# the same data-root (/volume2/@docker, written by docker 26.1.0, overlay2 on btrfs). The images,
# networks, named volumes (firefly_firefly_db, firefly_firefly_upload, ghostfolio_gf_pg,
# immich_model-cache) and the containers' own restart policies come back exactly as they were;
# nothing here (re)creates a container. Facts: README.md § Containers.
#
# Version note (nixos-unstable, flake.lock of 2026-11-01): `docker` is docker_29 (29.9.1);
# `docker_25` (25.0.16) is the only older major packaged, nothing near the 26.1 that wrote the
# data. 29.x keeps a prior overlay2 graphdriver instead of switching to the containerd image
# store (moby daemon/image_store_choice.go: "graphdriver-prior"), and storage-driver +
# containerd-snapshotter=false below make that explicit. If the dry run shows the old data-root
# is NOT accepted (dockerd fails to start, or `docker images`/`docker ps -a` come up empty), the
# fallback is `virtualisation.docker.package = pkgs.docker_25;`. Do NOT "fix" it by pruning,
# recreating or moving anything under /volume2/@docker.
{ config, lib, ... }:
let
  # Everything containers bind-mount lives on these. A container started while one of them is an
  # empty mount point (Sonarr/Radarr/Jellyfin on an empty /volume1/Media) is a data disaster.
  pools = [
    "/volume1"
    "/volume2"
    "/home"
  ];
  dataRoot = config.virtualisation.docker.daemon.settings.data-root;
in
{
  virtualisation.docker = {
    enable = true;
    # The containers' own restart policies (unless-stopped / always) are what bring the stacks back.
    enableOnBoot = true;

    storageDriver = "overlay2";
    logDriver = "json-file";

    # Never: the intentionally stopped containers (of-dl, agent-bridge, ...) have images that
    # `docker system prune` would delete as "unused".
    autoPrune.enable = false;

    daemon.settings = {
      data-root = "/volume2/@docker";
      # docker >= 29 defaults NEW installs to the containerd image store, which would not see the
      # old overlay2 images.
      features.containerd-snapshotter = false;
      # UGOS had no rotation at all. Only applies to containers created from now on (the log
      # config is stored per container): nas-watchdog already sets its own 5m x 3.
      log-opts = {
        max-size = "10m";
        max-file = "3";
      };
      # live-restore stays at the stateVersion default (off): `docker stop` on shutdown gives the
      # databases their stop signal, instead of systemd killing orphaned containers.
    };
  };

  systemd.services.docker = {
    unitConfig = {
      RequiresMountsFor = pools ++ [ dataRoot ];
      # RequiresMountsFor only helps when storage.nix declared a mount unit for the path; these
      # fail the start job outright when a pool is an empty directory instead of a mount.
      AssertPathIsMountPoint = pools;
      # A missing data-root would silently become a fresh, empty docker.
      AssertPathIsDirectory = dataRoot;
    };

    # Soft ordering only: jellyfin, immich (server + ML) and ollama map /dev/dri, and a container
    # that is started before the render node exists may never get retried. Wants= (not Requires=)
    # so a dead iGPU delays the daemon by the device timeout at most, never blocks it.
    wants = [ "dev-dri-renderD128.device" ];
    after = [ "dev-dri-renderD128.device" ];

    # A switch that touches docker (new nixpkgs, daemon.json) must not bounce every container
    # (gluetun and its network-namespace dependents, databases) behind our back. Restart it on
    # purpose: `systemctl restart docker`; the next boot always picks the new version.
    restartIfChanged = false;
  };

  # The guards above (and the ones in backup/ and user-services.nix) are only as good as the mounts
  # storage.nix declares. A warning, not an assertion, so this module evaluates on its own too.
  warnings = lib.optional (!(lib.all (m: config.fileSystems ? ${m}) pools)) ''
    docker.nix guards docker.service with ${lib.concatStringsSep " " pools}, but storage.nix does not
    declare all of them as fileSystems.
  '';

  boot.kernelModules = [
    # gluetun: --device /dev/net/tun (docker refuses to create the container when the node is
    # missing) and in-kernel WireGuard for ProtonVPN. Both were present on UGOS.
    "tun"
    "wireguard"
  ];

  # UGOS raises the inotify watch limit to 2M for Jellyfin/Sonarr/Radarr realtime monitoring of
  # the media tree; NixOS defaults it to 524288 (and max_user_instances to 524288, far above
  # UGOS's 512, so that one needs nothing). mkOverride 900 beats that mkDefault (1000) but still
  # yields to a plain value from base.nix.
  boot.kernel.sysctl."fs.inotify.max_user_watches" = lib.mkOverride 900 2000000;

  # jonaa runs `docker` / `docker compose` (v2 plugin, part of the nixpkgs docker CLI wrapper via
  # DOCKER_CLI_PLUGIN_DIRS) without sudo. Via the group, not users.users.jonaa.extraGroups: same
  # effect, and this module does not half-define the user that users.nix owns. (The docker gid
  # differs from UGOS's 121; no file on the pools is group-owned by it.)
  users.groups.docker.members = [ "jonaa" ];
}
