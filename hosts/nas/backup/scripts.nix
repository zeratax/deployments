# The ported UGOS restic scripts as store packages. A function (not inlined in default.nix) so
# test.nix can build the very same scripts around a fake `docker`.
{
  pkgs,
  # CLI used for `docker exec ... pg_dumpall`. default.nix passes the daemon's own package.
  docker,
  # pg_dumpall/pg_dump/psql of the native Immich and Paperless databases (default.nix passes the
  # server's own package: the dump client must not be older than the server).
  postgresql,
  systemd ? pkgs.systemd,
  # `nas-notify <title> <message>` (config.nas.notify.command): pushes a warning that does not
  # fail the run. Returns at once, always exits 0.
  notify,
}:
let
  mkScript =
    args:
    pkgs.writeShellApplication (
      {
        # The scripts capture every step's exit code by hand (rc=$?, fr=$?, ...), so no errexit.
        bashOptions = [
          "nounset"
          "pipefail"
        ];
        # Only the declared tools on PATH: a missing runtime input has to fail in test.nix, not on
        # the NAS at 03:30.
        inheritPath = false;
      }
      // args
    );

  # Shared fragments, put in front of the scripts that use them: what goes where (host NAS, the
  # two path groups) and the Hetzner repo (connection, credentials, the direct upload's state).
  sets = builtins.readFile ./sets.sh;
  offsiteRepo = builtins.readFile ./offsite-repo.sh;
in
{
  restic-backup = mkScript {
    name = "restic-backup";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.restic
      pkgs.util-linux # blkid, findmnt, mount
      pkgs.procps # pgrep
      systemd # systemctl is-active restic-offsite.service
      pkgs.python3 # sqlite3 .backup() of the SQLite DBs + status.json (stdlib only)
      docker
      postgresql # pg_dumpall, pg_dump, psql: the native Immich and Paperless dumps (runuser: util-linux)
    ];
    # The exclude list lives in the repo now; /volume2/docker/restic/exclude.txt is no longer read.
    runtimeEnv.EXCLUDE_FILE = "${./exclude.txt}";
    text = sets + builtins.readFile ./backup.sh;
  };

  restic-offsite-copy = mkScript {
    name = "restic-offsite-copy";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.restic
      pkgs.util-linux
      pkgs.openssh # restic's sftp.command is plain `ssh`
      pkgs.jq # which local snapshots to copy
      pkgs.procps # direct_status: pgrep
      systemd # direct_status: systemctl is-active
    ];
    runtimeEnv.NAS_NOTIFY = notify;
    text = offsiteRepo + builtins.readFile ./offsite-copy.sh;
  };

  restic-offsite-direct = mkScript {
    name = "restic-offsite-direct";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.restic
      pkgs.openssh
      pkgs.procps # direct_by_hand: pgrep
    ];
    runtimeEnv = {
      EXCLUDE_FILE = "${./exclude.txt}";
      NAS_NOTIFY = notify;
    };
    text = sets + offsiteRepo + builtins.readFile ./offsite-direct.sh;
  };

  restic-offsite-prune = mkScript {
    name = "restic-offsite-prune";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.restic
      pkgs.openssh
      pkgs.procps
      systemd
    ];
    text = offsiteRepo + builtins.readFile ./offsite-prune.sh;
  };
}
