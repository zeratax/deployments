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
# - publishCollection on (2026-12-22): the locked collection "Bald weg" holds what is in its grace
#   period, and badges mark those titles in jellyfin-web (a block in Branding → Custom CSS). While
#   dryRun is on, a dry-run approval shows there too, though nothing is deleted. Moonfin's home
#   row for the collection is a Moonbase admin default (Dashboard → Moonbase → Home Screen → Rows,
#   pushed to users with "Apply defaults", merge, keys homeSections + displayCollectionsRows).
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
#   1100 and the allocator). media-vote (the jobs) holds the API keys and qBittorrent's WebUI
#   login (sops `media-vote-jobs-env`, ./media-vote-secret.sh + ./media-vote-qbit-secret.sh) and
#   reads the library through group admin (the library is 0770 jonaa:admin), read-only.
#   media-vote-web holds only MEDIA_VOTE_SECRET (sops `media-vote-web-env`).
# - Both units reach loopback only (the module's default), so nothing depends on Docker's
#   subnets. Every service is a container publishing on 127.0.0.1 (the module's default URLs),
#   where docker's userland proxy delivers the connection from the compose gateway. qBittorrent's
#   auth whitelist (192.168.178.0/24, 127.0.0.1) doesn't contain that gateway, so on 127.0.0.1:8080
#   it wants a login: the jobs have it, the web unit gets 403. qBittorrent's LAN IP, which is
#   whitelisted (no auth), is out of both units' reach. (Until 2026-12-22 the jobs used that LAN
#   IP with the arr stack's compose subnet allowed; the subnet moved and the first run timed out.)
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
    publishCollection = true;
    collectionName = "Bald weg";
    badges = {
      enable = true;
      label = "Bald weg · {date}";
      labelUndated = "Bald weg";
      detail = "Wird ab {date} gelöscht. Abspielen oder als Favorit markieren behält es, ebenso 👍 oder 🕒 auf {site}.";
      detailUndated = "Wird bald gelöscht. Abspielen oder als Favorit markieren behält es, ebenso 👍 oder 🕒 auf {site}.";
      dateFormat = "%d.%m.";
    };
    nudge = {
      enable = false;
      text = "Auf {site} warten {pending} Titel auf deine Bewertung. Danke fürs Mithelfen!";
    };

    adminUsers = [ "jonaa" ];
    ignoredUsers = [ "homeassistant" ];

    # Jellyfin, Radarr, Sonarr, Seerr and qBittorrent: the module's default loopback URLs (see
    # Wiring above); all of them see the library as /data.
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
      supplementaryGroups = [ "admin" ];
    };
  };

  # root:root 0400, read by systemd for EnvironmentFile=; filled by ./media-vote-secret.sh.
  sops.secrets."media-vote-web-env".sopsFile = ./secrets/nas.yaml;
  sops.secrets."media-vote-jobs-env".sopsFile = ./secrets/nas.yaml;
}
