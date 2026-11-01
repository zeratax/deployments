# Tier-1 restic backup to the USB disk (daily) and the offsite copy to the Hetzner Storage Box
# (weekly), ported from UGOS behaviour-preservingly: ./backup.sh and ./offsite-copy.sh are the
# UGOS scripts (originals in ./ugos-original/), packaged by ./scripts.nix; the units/timers below
# are the UGOS ones. Unit names matter: backup.sh probes `restic-offsite.service` by name.
#
# Secrets stay where they are on pool2 and are only referenced by path:
#   /volume2/docker/restic/{backup.key,hetzner_ed25519,restic.env}
# Not ported on purpose: offsite-rsync.sh (dead approach), btrfs-scrub (storage.nix uses
# services.btrfs.autoScrub). offsite-prune.sh is a manual command, there is no timer for it.
{
  config,
  pkgs,
  ...
}:
let
  scripts = import ./scripts.nix {
    inherit pkgs;
    docker = config.virtualisation.docker.package;
    systemd = config.systemd.package;
  };

  resticDir = "/volume2/docker/restic";

  # Paths the scripts write to or read from. Backing up an empty /volume1 would put empty snapshots
  # into the repo and let forget age out the good ones, so neither unit starts without both pools.
  pools = [
    "/volume1"
    "/volume2"
  ];

  # What restic.env sets on UGOS, repeated so the units are self-describing. The EnvironmentFile
  # wins over Environment= in systemd, so a value that differs there still takes effect; the one
  # that must NOT (RESTIC_BIN, a dead UGOS store path) is overridden inside the scripts instead.
  # Systemd has no $HOME, hence RESTIC_CACHE_DIR (restic would fail or fill the root fs).
  environment = {
    RESTIC_PASSWORD_FILE = "${resticDir}/backup.key";
    RESTIC_USB_LABEL = "tier1-backup";
    RESTIC_REPO_SUBDIR = "restic";
    RESTIC_CACHE_DIR = "${resticDir}/cache";
  };

  # RequiresMountsFor is a no-op for a path without a mount unit; the assert fails the start instead.
  mountGuards = paths: {
    RequiresMountsFor = paths;
    AssertPathIsMountPoint = paths;
  };
in
{
  environment.systemPackages = [
    pkgs.restic # restores / ad-hoc repo inspection (the old ~/.nix-profile one died with the old /nix)
    scripts.restic-offsite-prune # manual: `sudo restic-offsite-prune`
  ];

  systemd.services.restic-backup = {
    description = "restic tier-1 backup to USB";
    wants = [
      "network-online.target"
      "docker.service" # pg_dumpall via `docker exec`
    ];
    after = [
      "network-online.target"
      "docker.service"
    ];
    unitConfig = mountGuards pools;
    inherit environment;
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = "${resticDir}/restic.env";
      ExecStart = "${scripts.restic-backup}/bin/restic-backup";
      Nice = 15;
      IOSchedulingClass = "idle";
      CPUSchedulingPolicy = "idle";
    };
    # A switch must never kill a running backup (multi-hour on the SMR disk); the next run picks
    # up the new script.
    restartIfChanged = false;
  };

  systemd.timers.restic-backup = {
    description = "Daily restic tier-1 backup";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 03:30:00";
      Persistent = true;
      RandomizedDelaySec = 900;
    };
  };

  systemd.services.restic-offsite = {
    description = "restic offsite copy to Hetzner storage box";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ];
    # Key, log and retry state live on pool2; the copy itself only reads the USB repo, so a dead
    # pool1 must not stop it from shipping what is already in the local repo.
    unitConfig = mountGuards [ "/volume2" ];
    inherit environment;
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = "${resticDir}/restic.env";
      ExecStart = "${scripts.restic-offsite-copy}/bin/restic-offsite-copy";
      Nice = 15;
      IOSchedulingClass = "idle";
    };
    # Same, and worse: a copy can run for days and is resumable, but not for free.
    restartIfChanged = false;
  };

  systemd.timers.restic-offsite = {
    description = "Weekly restic offsite copy to Hetzner";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "Sun 04:30";
      Persistent = true;
      RandomizedDelaySec = "30m";
    };
  };
}
