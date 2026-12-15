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
# containerd-snapshotter=false below make that explicit. docker-test.nix proves the round trip
# docker_25 -> docker_29 on a btrfs data-root (images, volumes, restart-policy containers). If the
# dry run shows the real data-root is NOT accepted (dockerd fails to start, or `docker images` /
# `docker ps -a` come up empty), the fallback is `virtualisation.docker.package = pkgs.docker_25;`.
# Do NOT "fix" it by pruning, recreating or moving anything under /volume2/@docker.
{
  config,
  lib,
  utils,
  ...
}:
let
  # Everything containers bind-mount lives on these. A container started while one of them is an
  # empty mount point (Sonarr/Radarr/Jellyfin on an empty /volume1/Media) is a data disaster.
  pools = [
    "/volume1"
    "/volume2"
    "/home"
    "/home/jonaa" # the NVMe subvolume inside /home: containers bind-mount paths under it
  ];
  # volume1.mount, volume2.mount, home.mount, home-jonaa.mount: what the fileSystems of storage.nix
  # turn into.
  poolMounts = map (p: "${utils.escapeSystemdPath p}.mount") pools;
  dataRoot = config.virtualisation.docker.daemon.settings.data-root;
in
{
  imports = [ ./notify.nix ];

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
    # Requisite+After, deliberately NOT RequiresMountsFor (= Requires+After): that would MOUNT a
    # pool an admin unmounted on purpose (an hours-long `btrfs check`) as soon as anything
    # socket-activates docker, e.g. a `docker exec` from a timer. Requisite= makes the boot wait for
    # the mounts (they are in the same transaction) and any later start fail fast while a pool is
    # not mounted; socket activation goes through this unit, so it is covered too.
    requisite = poolMounts;
    after = poolMounts ++ [
      # storage.nix fixes the share roots (jonaa:admin 0770 after the ugacl flag is cleared). The
      # arr stack runs as uid 1000 and must not start before /volume1's roots are fixed.
      "nas-roots-volume1.service"
      "nas-roots-volume2.service"
      "nas-roots-home.service"
      "nas-roots-home-jonaa.service"
    ];
    unitConfig = {
      # Second guard: also fails the start when a "pool" is merely a directory on the root disk.
      AssertPathIsMountPoint = pools;
      # A missing data-root would silently become a fresh, empty docker.
      AssertPathIsDirectory = dataRoot;
    };
    # Jona hears about a dockerd that gave up (upstream's Restart=always hit its start limit) and
    # about a start refused because a pool is down (Requisite=: "did not run").
    onFailure = [ config.nas.notify.onFailure ];

    # On UGOS the containers inherit containerd's infinity. dockerd under systemd only has the
    # default limit (soft 1024) and hands it to every container, which qBittorrent, Jellyfin and the
    # arr apps choke on. 1048576 is what `infinity` resolves to (fs.nr_open).
    serviceConfig.LimitNOFILE = 1048576;

    # A switch that touches docker (new nixpkgs, daemon.json) must not bounce every container
    # (gluetun and its network-namespace dependents, databases) behind our back. Restart it on
    # purpose: `systemctl restart docker`; the next boot always picks the new version.
    restartIfChanged = false;
  };

  # The ports the containers publish. Over IPv4 docker's DNAT bypasses INPUT, but over IPv6 the
  # userland docker-proxy listens in the host namespace, so the traffic goes through INPUT and
  # nixos-fw would drop it. UGOS had no firewall, so this keeps step-A reachability identical.
  # 80/443/8083 are native Caddy's since 2026-12-05 (caddy.nix opens them); Traefik and its
  # dashboard (8090) are gone.
  networking.firewall = {
    allowedTCPPorts = [
      8080 # gluetun: qBittorrent
      8085 # gluetun: SABnzbd
      9696 # prowlarr
      8989 # sonarr
      7878 # radarr
      5055 # seerr
      8096 # jellyfin
      2283 # immich
      3000 # jellystat
      3333 # ghostfolio
      8088 # firefly
      8089 # fints-importer
      10200 # piper
      10301 # onnx-asr (Parakeet)
      10303 # qwen3-asr
    ];
    allowedUDPPorts = [ 7359 ]; # jellyfin discovery
  };

  # The guards above (and the ones in backup/ and user-services.nix) are only as good as the mounts
  # storage.nix declares. A warning, not an assertion, so this module evaluates on its own too.
  warnings = lib.optional (!(lib.all (m: config.fileSystems ? ${m}) pools)) ''
    docker.nix requires the mount units ${lib.concatStringsSep " " poolMounts} (Requisite=), but
    storage.nix does not declare all of ${lib.concatStringsSep " " pools} as fileSystems.
  '';

  boot.kernelModules = [
    # gluetun: --device /dev/net/tun (docker refuses to create the container when the node is
    # missing) and in-kernel WireGuard for ProtonVPN. Both were present on UGOS.
    "tun"
    "wireguard"
  ];

  # The inotify watch limit the containers' media watchers need (2M, as on UGOS) is set once in
  # base.nix; a second definition at the same priority is an eval error.

  # jonaa runs `docker` / `docker compose` (v2 plugin, part of the nixpkgs docker CLI wrapper via
  # DOCKER_CLI_PLUGIN_DIRS) without sudo. Via the group, not users.users.jonaa.extraGroups: same
  # effect, and this module does not half-define the user that users.nix owns. (The docker gid
  # differs from UGOS's 121; no file on the pools is group-owned by it.)
  users.groups.docker.members = [ "jonaa" ];
}
