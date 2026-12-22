# media-vote on the NAS: users rate what they watched at https://vote.dmnd.sh, a weekly job turns
# ratings + watch history into deletion candidates, the owner approves each title by hand, it
# sits in "Leaving soon" for the grace period, then Radarr/Sonarr delete it. The app and its
# generic module (services.media-vote: web unit, jobs, timers, hardening) come from the
# media-vote flake input; this file only sets the NAS's values. Design: the media-vote repo's
# README.md and docs/DESIGN.md.
#
# SAFE BY DEFAULT, and kept that way here until the owner opts in after reviewing dry runs:
# - dryRun: the Radarr/Sonarr/qBittorrent/Seerr clients refuse every write before it is sent;
#   the daily job still runs the whole engine and writes what it would do to
#   /volume2/docker/media-vote/jobs/manifest.jsonl ("dry_run": true) and the review page.
# - publishCollection off: no "Leaving soon" collection in Jellyfin yet (the site says so).
# - nudge off: no pop-ups in Jellyfin.
#
# The only undo of a real deletion is the arr recycle bin: Radarr and Sonarr move the title's
# folder to /data/.recycle (= /volume1/Media/.recycle) and purge it after 7 days (both checked
# 2026-12-15, GET /api/v3/config/mediamanagement: recycleBin "/data/.recycle/",
# recycleBinCleanupDays 7). media-vote holds every deletion if either bin is unset or never
# emptied, and never deletes a file itself.
#
# Import exclusion stays on (importExclusion, the module's default): checked in the source of
# the running versions (Radarr v7.0.3.10918, Sonarr v5.0.0.3119), an import-list exclusion is
# only consulted by ImportListSyncService. The add validators behind POST /api/v3/movie and
# /api/v3/series (AddMovieValidator / AddSeriesValidator: root folder, path, ancestor, recycle
# bin) do not look at it, so a manual add or a new Seerr request for a deleted title still works;
# only the import lists stop re-adding it.
#
# Wiring:
# - Two users in group media-vote, plus group media-vote-notify (no members; it owns outbox/ and
#   outbox-failed/, only the root notify unit gets it). Ids pinned (files on pool2 are owned by
#   them; users.nix: the ids are load-bearing, clear of the container ids, btrbk's 990, immich's
#   1100 and the allocator). media-vote (the jobs) holds the API keys (sops `media-vote-jobs-env`) and reads
#   the library through group admin (the library is 0770 jonaa:admin), read-only.
#   media-vote-web holds only MEDIA_VOTE_SECRET (sops `media-vote-web-env`) and may reach
#   loopback only: qBittorrent answers 192.168.178.161 without auth and must stay out of its
#   reach (on 127.0.0.1 a request arrives from the docker gateway and gets 403). The jobs may
#   reach that qBittorrent (see jobs.extraAllowedAddresses below).
# - Every unit Requisite+After the pool mounts (as recycle.nix/backup do: a timer never mounts a
#   pool that was unmounted on purpose), onFailure nas-notify. Pushes (new candidates, every
#   approval with approver, date and dry-run/LIVE, holds, cancellations, deletions) go through
#   nas-notify via the module's root notify unit, so the app's own users need no privilege for
#   systemd-run.
# - State in /volume2/docker/media-vote: inside the nightly restic set. The 02:30 backup unit
#   writes a consistent copy (SQLite online backup) of db/media-vote.db to backup/media-vote.db
#   before the 03:30 restic run.
# - Caddy: site vote.dmnd.sh in caddy.nix -> 127.0.0.1:8240. Secrets: ./media-vote-secret.sh.
{ config, inputs, ... }:
{
  imports = [
    inputs.media-vote.nixosModules.default
    ./notify.nix
  ];

  services.media-vote = {
    enable = true;
    domain = "vote.dmnd.sh";
    port = 8240;
    stateDir = "/volume2/docker/media-vote";
    uid = 1110;
    webUid = 1111;
    gid = 1110;
    notifyGid = 1112; # group media-vote-notify: the outbox dirs; no members, only the root notify unit

    dryRun = true;
    publishCollection = false;
    nudge = {
      enable = false;
      text = "Auf {site} warten {pending} Titel auf deine Bewertung. Danke fürs Mithelfen!";
    };

    adminUsers = [ "jonaa" ];
    ignoredUsers = [ "homeassistant" ];

    # Jellyfin, Radarr, Sonarr and Seerr are containers publishing on loopback (the module's
    # default URLs); all of them and qBittorrent see the library as /data.
    urls.qbittorrent = "http://192.168.178.161:8080";
    libraryRoot = "/volume1/Media";
    pathMap."/data" = "/volume1/Media";
    forbiddenSubdirs = [
      ".recycle"
      "torrents"
      "usenet"
    ];

    requiredMounts = [
      "/volume1"
      "/volume2"
    ];
    notifyCommand = config.nas.notify.command;
    onFailure = [ config.nas.notify.onFailure ];

    web.environmentFile = config.sops.secrets."media-vote-web-env".path;
    jobs = {
      environmentFile = config.sops.secrets."media-vote-jobs-env".path;
      # qBittorrent on the LAN IP. A connection from the host to its own LAN IP is DNATed by
      # docker's OUTPUT rule to the container, and systemd's IP filter (cgroup egress BPF) runs
      # after that DNAT, so it sees the container address; both are allowed. qBittorrent lives in
      # gluetun's namespace on the compose network arr-stack_default, 192.168.0.0/20 (not pinned
      # in the compose file; recreated 2026-12-22 17:57 and got the same subnet). Checked
      # 2026-12-22 with systemd-run under this filter: with the subnet GET /api/v2/app/version
      # → 200, without it a timeout. If the network ever gets another subnet, the jobs fail
      # closed (timeout, onFailure push). Loopback needs nothing extra: docker's userland proxy
      # answers 127.0.0.1 itself (Radarr, Sonarr, Seerr, Jellyfin).
      extraAllowedAddresses = [
        "192.168.178.161/32"
        "192.168.0.0/20"
      ];
      supplementaryGroups = [ "admin" ];
    };
  };

  # root:root 0400, read by systemd for EnvironmentFile=; filled by ./media-vote-secret.sh.
  sops.secrets."media-vote-web-env".sopsFile = ./secrets/nas.yaml;
  sops.secrets."media-vote-jobs-env".sopsFile = ./secrets/nas.yaml;
}
