# archive-browser in production: the Nix-built package (flake input archive-browser) as SYSTEM
# services instead of the old `nix develop … uv run` user units. The module (backend, caddy UI,
# nightly timers, healthcheck) lives in the archive-browser repo; this file only enables it for the
# NAS. Hot-reload dev servers: user-services.nix (archive-browser-dev*, ports 8235/5174).
#
# Known MUTABLE edges: the external archivers (audiochan, hotaudio, pawchive, patreon-dl, …) still
# run as `nix develop ~/projects/<tool>`, and Fourthwall's playwright dumper is run from the
# ~/projects/archive-browser checkout (ARCHIVE_FOURTHWALL_DUMPER, set by the module).
{
  config,
  inputs,
  pkgs,
  ...
}:
{
  imports = [ inputs.archive-browser.nixosModules.default ];

  services.archive-browser = {
    enable = true;
    # The DB's loudness/probe numbers were made with UGOS's Jellyfin ffmpeg (7.1.1); nixpkgs'
    # jellyfin-ffmpeg is the same fork (8.1.x), the closest there is. Swapping to plain ffmpeg
    # would change every probe/encode/loudness pass.
    ffmpegPackage = pkgs.jellyfin-ffmpeg;
    # Owner of /volume2/docker/archive-browser (the DB + thumbs) and the ~/projects checkouts.
    user = "jonaa";
    group = "admin";
    # 8234 / 5173 are opened in network.nix, with the other LAN ports.
    port = 8234;
    uiPort = 5173;
    # /home/jonaa, not /home: the units run with HOME=/home/jonaa and a script under ~/projects,
    # and that is the NVMe mount, which pool1's /home being up says nothing about.
    requiredMounts = [
      "/home/jonaa"
      "/volume1"
      "/volume2"
    ];
    # The archiver's tracking DB, next to archive.db on the NVMe (moved off /volume1/Archive/stuff on
    # 2026-12-15: the creators page reads it, the nightly timers write it, and stuff/ is in no backup
    # set). backup/backup.sh dumps it.
    environment.ARCHIVE_ARCHIVER_DB_PATH = "/volume2/docker/archive-browser/archiver.db";
    # Ingest reads a reddit post through Kagi Extract ($4 per 1,000) when nothing free finds its
    # audio: backend/archiver/reddit_live.py. Without the file it just doesn't.
    environment.ARCHIVE_KAGI_API_KEY_FILE = config.sops.secrets."kagi-api-key".path;
  };

  # A file of its own: made with the public keys only (`sops encrypt --age …`).
  sops.secrets."kagi-api-key" = {
    sopsFile = ./secrets/archive-browser.yaml;
    owner = config.services.archive-browser.user;
  };
}
