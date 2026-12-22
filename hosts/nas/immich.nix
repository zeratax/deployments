# nas: Immich as the native module (STAGE-B row 10). Not imported from ./default.nix yet: the
# cutover imports it, runbook and rehearsal results in ./IMMICH-CUTOVER.md.
#
# Everything that decides whether the restored database keeps working lives here:
# - mediaLocation "/data" + BindPaths: the DB stores /data/... paths (originals, thumbnails,
#   encoded video, person thumbnails) and system_metadata.MediaLocation is "/data". The unit sees
#   exactly that, so no path rewrite and no tmpfiles `e` rule on the real library (the module
#   applies `e <mediaLocation> user group 0700`, which on /volume1/Media/Photos would take SMB's
#   access away at every activation).
# - Dedicated `immich` user: never jonaa, which SMB's forced user would give write access to the
#   library. The tree is immich-owned, modes as today (0755/0644, readable over SMB, not writable).
#   UMask 0022 keeps new files like that; the module's 0077 would hide new uploads from SMB.
#   storage.nix drops Photos from its root rules whenever services.immich is enabled, so importing
#   this module is what hands the Photos root to immich: see the runbook.
# - Postgres, redis and database auth come from the module (unix sockets, peer auth), no secrets.
#
# The module is enabled with immich-server held back by a stamp file: a first start on an empty
# database would run the migrations and create the schema the restore then collides with.
{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:
let
  # Immich 4 before nixpkgs-nas has it: package AND module from the nixpkgs-immich input (flake.nix).
  # The v4 module differs (no `settings = null`, the ML URL is IMMICH_CONFIG_MACHINE_LEARNING_URLS),
  # so the 3.x module from nixpkgs-nas cannot drive the 4.x package. Drop both once nixpkgs-nas has 4.x.
  immichSrc = inputs.nixpkgs-immich;
  immichPkgs = import immichSrc { inherit (pkgs.stdenv.hostPlatform) system; };
  mediaSource = "/volume1/Media/Photos";
  # Thumbnails and transcoded video are regenerable and rewritten by every upload and job, so they
  # live on the NVMe, bound over their /data paths: the DB keeps its /data/thumbs/... paths. A btrfs
  # subvolume of its own (made by hand 2026-12-15), so btrbk's pool2 snapshot leaves it out, and in
  # no restic set: after a restore, run the thumbnail and video-transcode jobs for all assets.
  # Missing dirs fail the start (226/NAMESPACE) instead of silently writing to the HDDs again.
  cacheSource = "/volume2/immich-cache";
  cacheFolders = [
    "thumbs"
    "encoded-video"
  ];
  # Written by the cutover after the restore, see ./IMMICH-CUTOVER.md. Inside the postgres data
  # dir on purpose: /var/lib/immich does not exist while this condition holds the unit back
  # (StateDirectory= only runs on a start), and a stamp next to the database is gone with it, so a
  # new, empty postgres major can never inherit a stamp from the old one.
  restoredStamp = "${config.services.postgresql.dataDir}/.immich-db-restored";
  poolMounts = [
    "volume1.mount"
    "volume2.mount"
  ];
in
{
  disabledModules = [ "services/web-apps/immich.nix" ];
  imports = [
    ./notify.nix
    "${immichSrc}/nixos/modules/services/web-apps/immich.nix"
  ];

  # Pinned: the files on the pool are owned by these ids (users.nix: the ids are load-bearing).
  # Not in users.nix' map: its assertions would fail on every VM that does not import this module.
  # Clear of the container ids it reserves (70, 999, 2000, 2999), btrbk's 990 and the allocator.
  users.users.immich.uid = 1100;
  users.groups.immich.gid = 1100;

  # A nixpkgs bump must not silently upgrade Immich, the postgres major or VectorChord: each
  # migrates the database on the next start. Dump first, then bump this deliberately.
  assertions = [
    {
      assertion =
        config.services.immich.package.version == "4.0.1"
        && config.services.postgresql.package.psqlSchema == "18"
        && config.services.postgresql.package.pkgs.vectorchord.version == "1.1.1";
      message = "Immich/postgres/vchord changed: dump first, then bump this deliberately (services/immich.md).";
    }
  ];

  services.immich = {
    enable = true;
    # 2283 stays as today: LAN clients use it directly, Caddy proxies photos.abdinghoff.org to
    # 127.0.0.1:2283. The Fritz!Box forwards only Caddy's ports.
    # "": all interfaces including IPv6, as the docker-proxy has it today.
    host = "";
    port = 2283;
    openFirewall = true;
    mediaLocation = "/data";
    # Reaches the module's commonServiceConfig, so both units (server + ML) get it.
    accelerationDevices = [ "/dev/dri/renderD128" ];
    environment.TZ = config.time.timeZone;
    package = immichPkgs.immich;
    # Admin settings stay in the DB (system_metadata) and editable in the web UI: v4 layers env >
    # config file > DB, and the module's config file only fixes newVersionCheck.enabled = false.
    # (v3 needed `settings = null` for that; v4's module no longer accepts null.)
    # v4 can download newer model exports ("v2"); keep the ones the existing CLIP and face
    # embeddings were made with until a deliberate switch (then re-run smart search + faces).
    machine-learning.environment.MACHINE_LEARNING_MODEL_REVISION = "main";
  };

  systemd.services.immich-server = {
    # Jona hears about a crash loop or a start refused because the pool is down.
    onFailure = [ config.nas.notify.onFailure ];
    after = poolMounts ++ [ "nas-roots-volume1.service" ];
    requisite = poolMounts;
    unitConfig = {
      ConditionPathExists = restoredStamp;
      AssertPathIsMountPoint = [
        "/volume1"
        "/volume2"
      ];
    };
    serviceConfig = {
      # systemd mounts /data before the binds below it.
      BindPaths = [ "${mediaSource}:/data" ] ++ map (f: "${cacheSource}/${f}:/data/${f}") cacheFolders;
      # QSV: renderD128 is 0666 on this box today, the group keeps it working if that tightens.
      SupplementaryGroups = [ "render" ];
      UMask = lib.mkForce "0022";
    };
  };

  systemd.services.immich-machine-learning.serviceConfig.SupplementaryGroups = [ "render" ];
}
