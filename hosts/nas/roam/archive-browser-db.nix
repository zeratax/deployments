# A daily copy of the live archive's databases for test servers in the "Archive Browser" folder's VM
# (./archive-browser.nix, `archive-dev`). The VM gets it read-only and works on copies of its own, so
# nothing done there reaches the archive. Made here because SQLite's WAL can't be read through a share.
#
# Left out of the copy: the devices that get pushes, and ingests under way. A server started on them
# would push to real phones and download the same things again.
# Test: ../tests/roam-archive-db.nix.
{ config, pkgs, ... }:
let
  name = "roam-archive-db";
  live = "/volume2/docker/archive-browser";
  copy = "/var/cache/${name}"; # in no backup set
in
{
  # Must exist before the first copy, or virtiofsd and with it the VM doesn't start.
  systemd.tmpfiles.rules = [ "d ${copy} 0750 jonaa roam -" ];

  systemd.services.${name} = {
    description = "Copy of the archive's databases for VM roam-archive";
    onFailure = [ config.nas.notify.onFailure ];
    unitConfig = {
      RequiresMountsFor = [ live ];
      AssertPathIsMountPoint = "/volume2";
    };
    path = [
      pkgs.coreutils
      pkgs.sqlite
    ];
    serviceConfig = {
      Type = "oneshot";
      User = "jonaa"; # the databases' owner: reading a WAL database writes its -shm
      Group = "roam";
      UMask = "0027";
      Nice = 10;
      IOSchedulingClass = "idle";
      TimeoutStartSec = "30min";
      ProtectSystem = "strict";
      ReadWritePaths = [
        live
        copy
      ];
      PrivateTmp = true;
      PrivateNetwork = true;
      NoNewPrivileges = true;
    };
    # Under a temporary name until it is complete. journal_mode: a WAL database can't be opened read-only
    # without its -shm.
    script = ''
      cd ${copy}
      rm -f ./*.new ./*.new-journal
      for db in archiver archive; do
        sqlite3 -bail -cmd ".timeout 60000" ${live}/$db.db ".backup $db.db.new"
        sqlite3 -bail $db.db.new "PRAGMA journal_mode = DELETE;" >/dev/null
      done
      sqlite3 -bail archive.db.new >/dev/null <<'SQL'
      PRAGMA secure_delete = ON;
      BEGIN;
      DELETE FROM push_subscriptions;
      DELETE FROM ingest_runs WHERE finished_at IS NULL;
      COMMIT;
      SQL
      for db in archiver archive; do
        mv $db.db.new $db.db
      done
    '';
  };

  systemd.timers.${name} = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnActiveSec = "2min"; # the first one; also after a boot
      OnCalendar = "*-*-* 07:30"; # after the nightly jobs
    };
  };
}
