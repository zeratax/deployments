# Tier-1 restic backup to the USB disk (daily) and the offsite copy to the Hetzner Storage Box
# (weekly), ported from UGOS behaviour-preservingly: ./backup.sh and ./offsite-copy.sh are the
# UGOS scripts (originals in ./ugos-original/), packaged by ./scripts.nix; those units/timers
# below are the UGOS ones. Unit names matter: backup.sh probes `restic-offsite.service` by name,
# offsite-repo.sh `restic-offsite-irreplaceable.service`.
#
# What goes where (./sets.sh): the USB repo gets both sets nightly. Hetzner gets the main set by
# the weekly copy and the irreplaceable set by its own nightly backup straight from the pool
# (restic-offsite-irreplaceable, new on NixOS, ./offsite-direct.sh says why: the repos' chunker
# polynomials differ, so the copy must not ship that set too).
#
# Secrets stay where they are on pool2 and are only referenced by path:
#   /volume2/docker/restic/{backup.key,hetzner_ed25519,restic.env}
# Not ported here: offsite-rsync.sh (dead approach), btrfs-scrub (storage.nix has its own
# btrfs-scrub.service/.timer under UGOS's name). offsite-prune.sh is a manual command, there is
# no timer for it. A failed or refused run (pool not mounted) is pushed to Jona (notify.nix).
{
  config,
  pkgs,
  utils,
  ...
}:
let
  scripts = import ./scripts.nix {
    inherit pkgs;
    docker = config.virtualisation.docker.package;
    # The native server's own package once it exists (immich.nix); until then any client, unused.
    postgresql = if config.services.postgresql.enable then config.services.postgresql.package else pkgs.postgresql;
    systemd = config.systemd.package;
    notify = config.nas.notify.command;
  };

  resticDir = "/volume2/docker/restic";

  # Paths the scripts write to or read from. Backing up an empty /volume1 would put empty snapshots
  # into the repo and let forget age out the good ones, so the nightly run does not start without
  # both pools.
  pools = [
    "/volume1"
    "/volume2"
  ];
  mountUnit = path: "${utils.escapeSystemdPath path}.mount";
  # mnt-tier1\x2dbackup.mount. Ordering only: a missing USB disk is a graceful "skip" in the
  # scripts, never a failed unit.
  usb = mountUnit "/mnt/tier1-backup";

  # Requisite+After, deliberately NOT RequiresMountsFor (= Requires+After): that would MOUNT a pool
  # an admin unmounted on purpose (an hours-long `btrfs check`) when the 03:30 timer fires. With
  # Requisite= a boot still waits for the mounts and any later start fails fast while one is not
  # mounted. AssertPathIsMountPoint stays as the second guard (a "pool" that is just a directory).
  guard = paths: {
    requisite = map mountUnit paths;
    unitConfig.AssertPathIsMountPoint = paths;
    # Also runs for a start refused by the Requisite= above ("did not run"): a skipped night is
    # news too. backup.sh's own soft cases (USB disk absent, a deferral) still exit 0.
    onFailure = [ config.nas.notify.onFailure ];
  };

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
in
{
  imports = [ ../notify.nix ];

  environment.systemPackages = [
    pkgs.restic # restores / ad-hoc repo inspection (the old ~/.nix-profile one died with the old /nix)
    scripts.restic-offsite-prune # manual: `sudo restic-offsite-prune`
  ];

  systemd.services.restic-backup = guard pools // {
    description = "restic tier-1 backup to USB";
    wants = [ "network-online.target" ];
    # docker.service is After= only (pg_dumpall via `docker exec`): a Wants= would start a docker
    # that was stopped on purpose.
    after = [
      "network-online.target"
      "docker.service"
    ]
    ++ map mountUnit pools
    ++ [ usb ];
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

  # Key, log and retry state live on pool2; the copy itself only reads the USB repo, so a dead
  # pool1 must not stop it from shipping what is already in the local repo.
  systemd.services.restic-offsite = guard [ "/volume2" ] // {
    description = "restic offsite copy to Hetzner storage box";
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      (mountUnit "/volume2")
      usb
    ];
    inherit environment;
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = "${resticDir}/restic.env";
      ExecStart = "${scripts.restic-offsite-copy}/bin/restic-offsite-copy";
      Nice = 15;
      IOSchedulingClass = "idle";
      # Stopping a stuck copy is the documented remedy (status.json) and restic copy resumes, so a
      # SIGTERM from `systemctl stop` or a shutdown is not a failure worth a push notification.
      SuccessExitStatus = "SIGTERM";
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

  # The irreplaceable set straight into the offsite repo, one snapshot per tree. Both pools: the
  # trees are on pool1, key, log and state on pool2. No USB disk, and no ordering against
  # restic-backup: another repo, backup.sh's lock probes do not see this unit, and the RAID takes
  # both readers. The first runs last days. The timer cannot fire while its unit is activating:
  # after a run that crossed 01:30 it starts one catch-up run right away (it counts from its last
  # trigger), so no overlap and no burst. A second start by hand merges into the running job.
  systemd.services.restic-offsite-irreplaceable = guard pools // {
    description = "restic irreplaceable set direct to Hetzner storage box";
    wants = [ "network-online.target" ];
    after = [ "network-online.target" ] ++ map mountUnit pools;
    inherit environment;
    serviceConfig = {
      Type = "oneshot";
      EnvironmentFile = "${resticDir}/restic.env";
      ExecStart = "${scripts.restic-offsite-direct}/bin/restic-offsite-direct";
      Nice = 15;
      IOSchedulingClass = "idle";
      CPUSchedulingPolicy = "idle";
      # A stop (by hand, or a shutdown) leaves the state "running": the prune keeps waiting and
      # the next run resumes. Not a failure worth a push, as for the copy.
      SuccessExitStatus = "SIGTERM";
      # A run that never ends must alarm: past this it is stopped as Result=timeout, which is a
      # failure (pushed) whatever SuccessExitStatus says. Well above the initial upload's days;
      # the next run resumes from what was uploaded. The weekly copy alarms on runs that stop
      # completing (offsite-copy.sh, MAX_DIRECT_DAYS).
      TimeoutStartSec = "4d";
    };
    # A switch must not kill a run that may have been uploading for a day.
    restartIfChanged = false;
  };

  systemd.timers.restic-offsite-irreplaceable = {
    description = "Nightly restic upload of the irreplaceable set to Hetzner";
    wantedBy = [ "timers.target" ];
    # Before the 03:30 USB backup: a run with nothing new to upload is done by then.
    timerConfig = {
      OnCalendar = "*-*-* 01:30:00";
      Persistent = true;
      RandomizedDelaySec = 900;
    };
  };
}
